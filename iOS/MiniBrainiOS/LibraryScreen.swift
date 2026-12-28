import MiniBrainCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LibraryScreen: View {
    @Bindable var model: AppModel
    @State private var photo: PhotosPickerItem?
    @State private var showPhotos = false
    @State private var showFiles = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.items) { item in
                    NavigationLink(value: item.id) { ItemRow(model: model, item: item) }
                        .swipeActions {
                            Button(role: .destructive) { model.trash(item) } label: { Label("Trash", systemImage: "trash") }
                        }
                }
            }
            .listStyle(.plain)
            .overlay {
                if model.items.isEmpty {
                    if model.query.isEmpty {
                        ContentUnavailableView("Nothing saved yet", systemImage: "brain",
                                               description: Text("Tap + to paste, pick a photo or a file, or sync from your Mac in Settings."))
                    } else {
                        ContentUnavailableView.search(text: model.query)
                    }
                }
            }
            .searchable(text: $model.query, prompt: "Search or title contains \"x\"")
            .navigationTitle("Library")
            .navigationDestination(for: String.self) { id in
                if let item = model.items.first(where: { $0.id == id }) ?? (try? model.repository.fetch(id)) ?? nil {
                    ItemDetailScreen(model: model, item: item)
                }
            }
            .refreshable { await model.reload() }
            .toolbar {
                Menu {
                    Button("Paste", systemImage: "doc.on.clipboard") { paste() }
                    Button("Photo", systemImage: "photo") { showPhotos = true }
                    Button("File", systemImage: "folder") { showFiles = true }
                } label: { Image(systemName: "plus") }
            }
            .photosPicker(isPresented: $showPhotos, selection: $photo, matching: .images)
            .onChange(of: photo) { _, picked in
                guard let picked else { return }
                Task {
                    if let data = try? await picked.loadTransferable(type: Data.self) { model.add(.imageData(data)) }
                    photo = nil
                }
            }
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { urls.forEach(model.addFile) }
            }
            .alert("MiniBrain", isPresented: .constant(model.error != nil)) {
                Button("OK") { model.error = nil }
            } message: { Text(model.error ?? "") }
        }
    }

    private func paste() {
        let pb = UIPasteboard.general
        if let url = pb.url, url.scheme?.hasPrefix("http") == true { model.add(.url(url)) }
        else if let image = pb.image, let data = image.pngData() { model.add(.imageData(data)) }
        else if let text = pb.string, !text.isEmpty {
            if let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme?.hasPrefix("http") == true {
                model.add(.url(url))
            } else {
                model.add(.plainText(text))
            }
        } else {
            model.error = "The clipboard is empty."
        }
    }
}

struct ItemRow: View {
    let model: AppModel
    let item: Item

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Thumbnail(url: model.imageURL(item), symbol: item.type.symbol)
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title.isEmpty ? "Untitled" : item.title).font(.body.weight(.semibold)).lineLimit(2)
                if let host = item.url.flatMap({ URL(string: $0)?.host() }) {
                    Text(host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if !item.content.isEmpty {
                    Text(item.content.prefix(200)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                let names = (model.tags[item.id] ?? []).map(\.name)
                if !names.isEmpty {
                    Text(names.prefix(4).map { "#\($0)" }.joined(separator: "  "))
                        .font(.caption2).foregroundStyle(.tint).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct Thumbnail: View {
    let url: URL?
    let symbol: String

    var body: some View {
        if let url, let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image).resizable().scaledToFill()
        } else {
            ZStack {
                Color(.secondarySystemBackground)
                Image(systemName: symbol).foregroundStyle(.secondary)
            }
        }
    }
}
