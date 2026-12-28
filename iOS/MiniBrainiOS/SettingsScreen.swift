import MiniBrainCore
import SwiftUI
import UniformTypeIdentifiers

/// Settings › Sync: same bucket and engine as the Mac (Settings › Sync).
struct SettingsScreen: View {
    let model: AppModel
    @State private var keyEmail: String?
    @State private var lastSync: Date?
    @State private var error: String?
    @State private var importing = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Google Cloud Storage") {
                    LabeledContent("Bucket", value: CloudSync.bucket)
                    LabeledContent("Service account") {
                        Text(keyEmail ?? "None").lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(keyEmail == nil ? .secondary : .primary)
                    }
                    Button(keyEmail == nil ? "Import Key…" : "Replace Key…") { importing = true }
                }
                Section {
                    Button {
                        model.syncNow()
                    } label: {
                        HStack {
                            Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if model.isSyncing { ProgressView() }
                        }
                    }
                    .disabled(model.isSyncing || keyEmail == nil)
                    if let status = model.syncStatus { Text(status).font(.footnote).foregroundStyle(.secondary) }
                    if let error = model.syncError ?? error { Text(error).font(.footnote).foregroundStyle(.red).textSelection(.enabled) }
                } footer: {
                    Text(lastSync.map { "Last synced \($0.formatted(date: .abbreviated, time: .shortened)). " } ?? "Not synced yet. ")
                        + Text("Merges with the library in the bucket: the newest edit of each item wins, deletions carry over, files are synced too.")
                }
                Section("About") {
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")
                    LabeledContent("Items", value: "\(model.items.count)")
                }
            }
            .navigationTitle("Settings")
            .onAppear(perform: refresh)
            .onChange(of: model.isSyncing) { refresh() }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                guard case .success(let url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    try ServiceAccountKeychain.save(Data(contentsOf: url))
                    error = nil
                } catch {
                    self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
                refresh()
            }
        }
    }

    private func refresh() {
        keyEmail = CloudSync.keyEmail(model.paths)
        lastSync = CloudSync.loadConfig(model.paths)?.lastSync
    }
}
