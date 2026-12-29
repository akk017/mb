import MiniBrainCore
import SwiftUI
import UniformTypeIdentifiers

/// Settings › Sync: same bucket and engine as the Mac (Settings › Sync).
struct SettingsScreen: View {
    let model: AppModel
    @State private var keyEmail: String?
    @State private var firebaseKeyEmail: String?
    @State private var importingKey = SyncKey.bucket
    @State private var lastSync: Date?
    @State private var error: String?
    @State private var importing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Live sync", value: model.live.label)
                    if let problem = model.live.problem { Text(problem).font(.footnote).foregroundStyle(.orange).textSelection(.enabled) }
                    keyRows(firebaseKeyEmail, .firebase)
                } header: {
                    Text("Firebase")
                } footer: {
                    Text("Changes sync within seconds while the app is open. Images and PDFs go through the bucket below.")
                }
                Section("Google Cloud Storage") {
                    LabeledContent("Bucket", value: CloudSync.bucket)
                    keyRows(keyEmail, .bucket)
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
                    try ServiceAccountKeychain.save(Data(contentsOf: url), as: importingKey)
                    error = nil
                    model.connect()
                } catch {
                    self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
                refresh()
            }
        }
    }

    @ViewBuilder private func keyRows(_ email: String?, _ key: SyncKey) -> some View {
        LabeledContent("Service account") {
            Text(email ?? "None").lineLimit(1).truncationMode(.middle)
                .foregroundStyle(email == nil ? .secondary : .primary)
        }
        Button(email == nil ? "Import Key…" : "Replace Key…") {
            importingKey = key
            importing = true
        }
    }

    private func refresh() {
        keyEmail = CloudSync.keyEmail(model.paths)
        firebaseKeyEmail = CloudSync.keyEmail(model.paths, for: .firebase)
        lastSync = CloudSync.loadConfig(model.paths)?.lastSync
    }
}
