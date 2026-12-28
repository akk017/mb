import MiniBrainCore
import SwiftUI

struct ItemDetailScreen: View {
    let model: AppModel
    let item: Item
    @Environment(\.dismiss) private var dismiss

    private var tags: [ItemTag] { model.tags[item.id] ?? ((try? model.repository.tags(for: item.id)) ?? []) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(item.title.isEmpty ? "Untitled" : item.title)
                    .font(.title.bold())
                    .textSelection(.enabled)

                VStack(alignment: .leading, spacing: 10) {
                    property("Tags", "list.bullet") { chips(tags.filter { $0.source == .user }) }
                    property("Auto Tags", "sparkles") { chips(tags.filter { $0.source != .user }) }
                    property("Kind", item.type.symbol) { Text(model.kindName(item)) }
                    property("Created", "clock") { Text(item.createdAt.formatted(date: .abbreviated, time: .shortened)) }
                    if let link = item.url, let url = URL(string: link) {
                        property("URL", "link") { Link(url.host() ?? link, destination: url).lineLimit(1) }
                    }
                }
                .font(.subheadline)

                if let url = model.imageURL(item), let image = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: image).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                if let file = model.fileURL(item), item.type == .pdf || item.type == .file {
                    ShareLink(item: file) { Label("Open file", systemImage: "square.and.arrow.up") }
                }
                if !item.note.isEmpty {
                    Divider()
                    markdown(item.note)
                }
                if !item.content.isEmpty, item.type != .image {
                    Divider()
                    markdown(String(item.content.prefix(50_000)))
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button(role: .destructive) {
                model.trash(item)
                dismiss()
            } label: { Image(systemName: "trash") }
        }
    }

    private func property(_ label: String, _ symbol: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Label(label, systemImage: symbol).foregroundStyle(.secondary).frame(width: 120, alignment: .leading)
            value().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func chips(_ tags: [ItemTag]) -> some View {
        if tags.isEmpty {
            Text("None").foregroundStyle(.tertiary)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(tags, id: \.name) { tag in
                        Text(tag.name).font(.caption)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                }
            }
        }
    }

    private func markdown(_ text: String) -> some View {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let rendered = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        return Text(rendered).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }
}
