import AppKit
import Foundation
import Testing
@testable import MiniBrainCore
@testable import MiniBrainUI

/// Permanent delete (Trash › Delete Permanently / Empty Trash) removes the
/// item and its files (image / PDF / link cover).
@Suite @MainActor struct DeleteItemTests {
    func png(_ color: NSColor = .red) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: 0, y: 0, width: 4, height: 4).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    @Test func deletingImageItemRemovesRowAndFile() throws {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let item = try capture.capture(.imageData(png()))
        let hash = try #require(item.blobHash)
        #expect(env.blobs.exists(hash))
        let removed = try env.repo.deletePermanently([item.id], blobs: env.blobs)
        #expect(removed == 1)
        #expect(try env.repo.fetch(item.id) == nil)
        #expect(!env.blobs.exists(hash))
    }

    @Test func deletingLinkRemovesItsCover() throws {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let link = try capture.capture(.url(URL(string: "https://example.com")!))
        let editor = ItemEditor(database: env.db, blobs: env.blobs, clock: env.clock)
        let withCover = try editor.setImage(png(.blue), for: link.id)
        let cover = try #require(withCover.meta["preview_blob"]?.stringValue)
        #expect(env.blobs.exists(cover))
        try env.repo.deletePermanently([link.id], blobs: env.blobs)
        #expect(!env.blobs.exists(cover))
    }

    @Test func sharedFileStaysWhileAnotherItemUsesIt() throws {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let data = png(.green)
        let a = try capture.capture(.imageData(data))
        let b = try capture.capture(.imageData(data)) // same bytes, same blob
        let hash = try #require(a.blobHash)
        #expect(b.blobHash == hash)
        try env.repo.deletePermanently([a.id], blobs: env.blobs)
        #expect(env.blobs.exists(hash))
        try env.repo.deletePermanently([b.id], blobs: env.blobs)
        #expect(!env.blobs.exists(hash))
    }

    @Test func itemActionsDeleteRemovesFile() throws {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let item = try capture.capture(.imageData(png()))
        let actions = ItemActions(workspace: FakeWorkspace(), pasteboard: FakePasteboardWriter(), blobs: env.blobs, repository: env.repo)
        try actions.delete(item)
        #expect(try env.repo.fetch(item.id) == nil)
        #expect(!env.blobs.exists(item.blobHash!))
    }

    @Test func bulkPermanentDeleteRemovesSelectedItemsAndFiles() async throws {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let items = try [NSColor.red, .blue, .green].map { try capture.capture(.imageData(png($0))) }
        let vm = LibraryViewModel(search: SearchService(database: env.db, parser: QueryParser(timeZone: utc)),
                                  repository: env.repo, clock: env.clock)
        vm.blobs = env.blobs
        await vm.performSearch()
        vm.select(items[0].id)
        vm.select(items[1].id, toggle: true)
        await vm.deletePermanently(vm.selectedIDs)
        #expect(vm.selectedIDs.isEmpty)
        #expect(try env.repo.count(includeTrashed: true) == 1)
        #expect(!env.blobs.exists(items[0].blobHash!))
        #expect(!env.blobs.exists(items[1].blobHash!))
        #expect(env.blobs.exists(items[2].blobHash!))
    }

    @Test func launchCleanupRemovesPreviouslyTrashedItemsAndFiles() throws {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let old = try capture.capture(.imageData(png()))
        try env.repo.trash(old.id) // trashed by an earlier version
        let kept = try capture.capture(.imageData(png(.blue)))
        let purged = try env.repo.purgeTrash(olderThan: 0, blobs: env.blobs)
        #expect(purged == 1)
        #expect(!env.blobs.exists(old.blobHash!))
        #expect(env.blobs.exists(kept.blobHash!))
    }

    @Test func galleryCardHasNoHoverShadow() {
        #expect(GalleryCard.hoverShadowRadius == 0)
    }
}


/// Sidebar › Trash: Delete moves items here; Put Back, Delete Permanently,
/// Empty Trash. No dialogs.
@Suite @MainActor struct LibraryTrashTests {
    func make() async throws -> (TestEnv, LibraryViewModel, [Item]) {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let items = try ["alpha note", "beta note", "gamma note"].map { try capture.capture(.plainText($0)) }
        let vm = LibraryViewModel(search: SearchService(database: env.db, parser: QueryParser(timeZone: utc)),
                                  repository: env.repo, clock: env.clock)
        vm.blobs = env.blobs
        await vm.performSearch()
        return (env, vm, items)
    }

    @Test func deleteMovesToTrashImmediately() async throws {
        let (env, vm, items) = try await make()
        await vm.moveToTrash([items[0].id])
        #expect(try env.repo.fetch(items[0].id)?.isTrashed == true)
        #expect(!vm.results.map(\.id).contains(items[0].id))
        #expect(vm.trashCount == 1)
    }

    @Test func trashViewListsOnlyTrashedItems() async throws {
        let (_, vm, items) = try await make()
        await vm.moveToTrash([items[0].id, items[1].id])
        vm.showingTrash = true
        await vm.performSearch()
        #expect(Set(vm.results.map(\.id)) == [items[0].id, items[1].id])
        vm.searchText = "beta"
        await vm.performSearch()
        #expect(vm.results.map(\.id) == [items[1].id])
    }

    @Test func choosingAnotherSidebarRowLeavesTrash() async throws {
        let (_, vm, _) = try await make()
        vm.showingTrash = true
        vm.filters.type = .text
        #expect(!vm.showingTrash)
        vm.showingTrash = true
        vm.showAllItems()
        #expect(!vm.showingTrash)
        #expect(vm.filters.isEmpty)
    }

    @Test func putBackRestores() async throws {
        let (env, vm, items) = try await make()
        await vm.moveToTrash([items[2].id])
        vm.showingTrash = true
        await vm.restore([items[2].id])
        #expect(try env.repo.fetch(items[2].id)?.isTrashed == false)
        #expect(vm.results.isEmpty)
        #expect(vm.trashCount == 0)
    }

    @Test func deletePermanentlyFromTrash() async throws {
        let (env, vm, items) = try await make()
        await vm.moveToTrash([items[0].id])
        vm.showingTrash = true
        await vm.deletePermanently([items[0].id])
        #expect(try env.repo.fetch(items[0].id) == nil)
        #expect(vm.trashCount == 0)
    }

    @Test func emptyTrashRemovesOnlyTrashedItemsAndFiles() async throws {
        let (env, vm, items) = try await make()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let image = try capture.capture(.imageData(DeleteItemTests().png()))
        await vm.moveToTrash([items[0].id, image.id])
        vm.showingTrash = true
        await vm.emptyTrash()
        #expect(try env.repo.fetch(items[0].id) == nil)
        #expect(try env.repo.fetch(image.id) == nil)
        #expect(!env.blobs.exists(image.blobHash!))
        #expect(try env.repo.count() == 2)
        #expect(vm.results.isEmpty)
        #expect(vm.trashCount == 0)
    }

    @Test func commandDeleteInTrashDeletesPermanently() async throws {
        let (env, vm, items) = try await make()
        await vm.moveToTrash([items[0].id])
        vm.showingTrash = true
        await vm.performSearch()
        vm.select(items[0].id)
        await vm.deleteSelectionForKey()
        #expect(try env.repo.fetch(items[0].id) == nil)
        vm.showingTrash = false
        await vm.performSearch()
        vm.select(items[1].id)
        await vm.deleteSelectionForKey()
        #expect(try env.repo.fetch(items[1].id)?.isTrashed == true) // outside Trash: to Trash
    }

    @Test func deleteTagHasNoDialogAndRemovesTag() async throws {
        let (env, vm, items) = try await make()
        try vm.addTag("temp", to: items[0].id)
        try await vm.deleteTagEverywhere("temp")
        #expect(try env.repo.tags(for: items[0].id).isEmpty)
    }
}
