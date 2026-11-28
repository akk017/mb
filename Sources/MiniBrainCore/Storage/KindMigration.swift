import Foundation

/// One-time move of each kind's Link/URL field into `Item.url`, run at
/// launch. Backs up the database first and does nothing if the backup fails,
/// so no data can be lost. Every touched value is logged.
public enum KindMigration {
    public enum Outcome: Equatable, Sendable {
        case notNeeded
        case merged(CustomTypeRepository.URLFieldMergeReport, backup: URL)
        case skipped(reason: String)
    }

    @discardableResult
    public static func run(database: AppDatabase, customTypes: CustomTypeRepository,
                           backupDirectory: URL, log: Log = .shared) -> Outcome {
        do {
            guard try customTypes.needsURLFieldMerge() else { return .notNeeded }
        } catch {
            log.error("kinds: check failed, not merging: \(error)", "migration")
            return .skipped(reason: "\(error)")
        }
        let backup: URL
        do {
            backup = try database.backup(toDirectory: backupDirectory, label: "before-link-merge")
            log.info("kinds: database backed up to \(backup.path)", "migration")
        } catch {
            log.error("kinds: backup failed, not merging: \(error)", "migration")
            return .skipped(reason: "backup failed: \(error)")
        }
        do {
            let report = try customTypes.mergeURLFields()
            log.info("kinds: Link → URL moved=\(report.moved) toNote=\(report.movedToNote) duplicatesRemoved=\(report.droppedDuplicates.count)", "migration")
            for d in report.droppedDuplicates {
                log.info("kinds: item=\(d.itemID) kept url=\(d.keptURL) removed Link=\(d.value)", "migration")
            }
            return .merged(report, backup: backup)
        } catch {
            log.error("kinds: merge failed (database unchanged): \(error)", "migration")
            return .skipped(reason: "\(error)")
        }
    }
}
