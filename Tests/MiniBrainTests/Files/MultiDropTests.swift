import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import MiniBrainCore
@testable import MiniBrainUI

/// Several files in one drag (or one ⌘V) → one item each. A single thing
/// delivered in pieces (link + its title text) still becomes one item.
@Suite @MainActor struct MultiDropTests {
    func make() throws -> (TestEnv, CustomTypeRepository, DropBoxViewModel) {
        let env = try TestEnv()
        let repo = CustomTypeRepository(database: env.db, clock: env.clock)
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        return (env, repo, DropBoxViewModel(capturer: capture, customTypes: repo, clock: FakeClock()))
    }

    func files(_ tmp: TempDir) throws -> [URL] {
        let a = tmp.url.appendingPathComponent("a.md"), b = tmp.url.appendingPathComponent("b.zip"),
            c = tmp.url.appendingPathComponent("c.txt")
        try "# Alpha".write(to: a, atomically: true, encoding: .utf8)
        try Data([0x50, 0x4B, 3, 4]).write(to: b)
        try "gamma".write(to: c, atomically: true, encoding: .utf8)
        return [a, b, c]
    }

    func providers(_ urls: [URL]) -> [NSItemProvider] { urls.map { NSItemProvider(contentsOf: $0)! } }

    @Test func mapperSplitsSeveralFiles() async throws {
        let tmp = try TempDir()
        let payloads = try await ItemProviderMapper.payloads(from: providers(try files(tmp)))
        #expect(payloads.count == 3)
        #expect(payloads[0].markdown == "# Alpha")
        #expect(payloads[1].file?.name == "b.zip")
        #expect(payloads[2].plainText == "gamma")
    }

    @Test func linkPlusTitleStaysOneItem() async throws {
        let url = NSItemProvider(object: URL(string: "https://example.dev")! as NSURL)
        let text = NSItemProvider(object: "A dev site" as NSString)
        #expect(try await ItemProviderMapper.payloads(from: [url, text]).count == 1)
    }

    @Test func dropSavesEachFile() async throws {
        let (env, _, vm) = try make()
        let tmp = try TempDir()
        #expect(await vm.drop(providers(try files(tmp))))
        #expect(vm.state == .saved(title: "3 items"))
        let kinds = Set(try env.repo.fetchAll().map(\.type))
        #expect(kinds == [.markdown, .file, .text])
    }

    @Test func dropOnKindZoneFilesEveryItemWithoutTheNameForm() async throws {
        let (env, repo, vm) = try make()
        let products = try repo.create(name: "Products")
        let tmp = try TempDir()
        #expect(await vm.drop(providers(try files(tmp)), into: products))
        #expect(vm.state == .saved(title: "3 items to Products"))
        #expect(try env.repo.fetchAll().allSatisfy { $0.customTypeID == products.id })
    }

    @Test func shiftDropAsksOnceThenFilesAll() async throws {
        let (env, repo, vm) = try make()
        let gifts = try repo.create(name: "Gifts")
        let tmp = try TempDir()
        #expect(await vm.drop(providers(try files(tmp)), chooseType: true))
        guard case .choosingType = vm.state else { Issue.record("expected chooser, got \(vm.state)"); return }
        await vm.choose(gifts)
        #expect(vm.state == .saved(title: "3 items to Gifts"))
        #expect(try env.repo.count() == 3)
    }

    @Test func oneBadFileDoesNotStopTheRest() async throws {
        let (env, _, vm) = try make()
        let tmp = try TempDir()
        var urls = try files(tmp)
        let empty = tmp.url.appendingPathComponent("empty.txt")
        try Data().write(to: empty) // nothing to save
        urls.append(empty)
        #expect(await vm.drop(providers(urls)))
        #expect(vm.state == .saved(title: "3 items · 1 failed"))
        #expect(try env.repo.count() == 3)
    }

    @Test func pastingSeveralCopiedFilesSavesEach() async throws {
        let (env, _, vm) = try make()
        let tmp = try TempDir()
        var pb = FakePasteboard()
        pb.fileURLs = try files(tmp)
        #expect(await vm.paste(pb))
        #expect(vm.state == .saved(title: "3 items"))
        #expect(try env.repo.count() == 3)
    }
}

/// The real shape from the log: N providers, each only `com.adobe.pdf`.
@Suite @MainActor struct FinderMultiPDFTests {
    @Test func manyPDFsEachOnlyTheirTypeSaveAsManyItems() async throws {
        let env = try TestEnv()
        let tmp = try TempDir()
        let pdfData = try Fixtures.data("sample.pdf")
        var providers: [NSItemProvider] = []
        for i in 1...4 {
            let url = tmp.url.appendingPathComponent("doc\(i).pdf")
            // Different bytes per file so each is its own blob.
            try (pdfData + Data("%\(i)".utf8)).write(to: url)
            let p = NSItemProvider()
            p.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [.openInPlace], visibility: .all) { done in
                done(url, true, nil); return nil
            }
            providers.append(p) // no suggestedName, like the log
        }
        let vm = DropBoxViewModel(capturer: CaptureService(database: env.db, blobs: env.blobs, clock: env.clock),
                                  customTypes: CustomTypeRepository(database: env.db), clock: FakeClock())
        #expect(await vm.drop(providers))
        #expect(vm.state == .saved(title: "4 items"))
        #expect(try env.repo.fetchAll().filter { $0.type == .pdf }.count == 4)
    }
}
