import AppKit
import MiniBrainCore
import SwiftUI
import UniformTypeIdentifiers

/// Settings › Sync: merges this library with the one in the bucket
/// (Google Cloud Storage), the same engine as `mbtool sync`.
@MainActor
@Observable
public final class SyncController {
    public let paths: AppPaths
    public private(set) var isSyncing = false
    public private(set) var status: String?
    public private(set) var error: String?
    public private(set) var keyEmail: String?
    public private(set) var lastSync: Date?
    private let onSynced: () -> Void

    public init(paths: AppPaths, onSynced: @escaping () -> Void = {}) {
        self.paths = paths
        self.onSynced = onSynced
        reload()
    }

    func reload() {
        keyEmail = CloudSync.keyEmail(paths)
        lastSync = CloudSync.loadConfig(paths)?.lastSync
    }

    public func syncNow() {
        guard !isSyncing else { return }
        isSyncing = true
        error = nil
        status = "Starting"
        let paths = paths
        Task {
            do {
                let outcome = try await CloudSync.run(paths: paths) { message in
                    Task { @MainActor in self.status = message }
                }
                let r = outcome.report
                let changed = r.count(.create) + r.count(.update) + r.count(.delete)
                status = changed == 0 && !outcome.uploaded
                    ? "Up to date."
                    : "Done: \(r.count(.create)) new, \(r.count(.update)) updated, \(r.count(.delete)) deleted here\(outcome.uploaded ? "; bucket updated" : "")."
                Log.shared.info("sync done created=\(r.count(.create)) updated=\(r.count(.update)) deleted=\(r.count(.delete)) uploaded=\(outcome.uploaded)", "sync")
                onSynced()
            } catch {
                status = nil
                self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                Log.shared.error("sync failed: \(error)", "sync")
            }
            isSyncing = false
            reload()
        }
    }

    public func importKey() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choose the service account JSON key"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ServiceAccountKeychain.save(Data(contentsOf: url))
            error = nil
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
        reload()
    }
}

struct SyncSettingsTab: View {
    @Bindable var controller: SyncController

    var body: some View {
        Form {
            Section("Google Cloud Storage") {
                LabeledContent("Bucket") { Text(CloudSync.bucket).textSelection(.enabled) }
                LabeledContent("Service account") {
                    HStack {
                        Text(controller.keyEmail ?? "None").foregroundStyle(controller.keyEmail == nil ? .secondary : .primary)
                            .lineLimit(1).truncationMode(.middle)
                        Button("Import Key…") { controller.importKey() }
                    }
                }
            }
            Section {
                HStack(spacing: 10) {
                    Button {
                        controller.syncNow()
                    } label: {
                        Label { Text("Sync Now") } icon: { Icon(.refreshCw, size: 14) }
                    }
                    .disabled(controller.isSyncing || controller.keyEmail == nil)
                    if controller.isSyncing { ProgressView().controlSize(.small) }
                    Spacer()
                }
                if let status = controller.status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
                if let error = controller.error {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
                Text(controller.lastSync.map { "Last synced \($0.formatted(date: .abbreviated, time: .shortened))." } ?? "Not synced yet.")
                    .font(.caption).foregroundStyle(.secondary)
            } footer: {
                Text("Merges this library with the bucket: the newest edit of each item wins, deletions carry over, and brain.db is backed up before it changes. Files (images, PDFs) are synced too.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
