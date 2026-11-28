import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MiniBrainCore
@testable import MiniBrainUI

/// Right-click on an image: "Show in Finder" and "Copy Path" for the file
/// that image is stored in.
@Suite @MainActor struct ImageLocationTests {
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

    func make() throws -> (TestEnv, ItemActions, FakeWorkspace, FakePasteboardWriter, CaptureService) {
        let env = try TestEnv()
        let ws = FakeWorkspace(), pb = FakePasteboardWriter()
        let actions = ItemActions(workspace: ws, pasteboard: pb, blobs: env.blobs, repository: env.repo)
        return (env, actions, ws, pb, CaptureService(database: env.db, blobs: env.blobs, clock: env.clock))
    }

    @Test func imageItemShowsAndCopiesItsFile() throws {
        let (env, actions, ws, pb, capture) = try make()
        let image = try capture.capture(.imageData(png()))
        let file = try #require(image.blobHash.flatMap(env.blobs.url(for:)))
        #expect(actions.imageURL(for: image) == file)
        #expect(actions.showImageInFinder(image))
        #expect(ws.revealed == [[file]])
        #expect(actions.copyImagePath(image))
        #expect(pb.strings[.string] == file.path)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func linkWithCoverUsesTheCoverFile() throws {
        let (env, actions, ws, pb, capture) = try make()
        let link = try capture.capture(.url(URL(string: "https://example.com")!))
        #expect(actions.imageURL(for: link) == nil)
        #expect(!actions.showImageInFinder(link))
        #expect(!actions.copyImagePath(link))
        #expect(ws.revealed.isEmpty && pb.strings.isEmpty)

        let withCover = try ItemEditor(database: env.db, blobs: env.blobs, clock: env.clock).setImage(png(.blue), for: link.id)
        let cover = try #require(withCover.meta["preview_blob"]?.stringValue.flatMap(env.blobs.url(for:)))
        #expect(actions.showImageInFinder(withCover))
        #expect(ws.revealed == [[cover]])
        #expect(actions.copyImagePath(withCover))
        #expect(pb.strings[.string] == cover.path)
    }

    @Test func pdfWithCustomCoverPointsAtTheShownCover() throws {
        let (env, actions, _, _, capture) = try make()
        let pdf = try capture.capture(.pdfData(try Fixtures.data("sample.pdf")))
        #expect(actions.imageURL(for: pdf) == pdf.blobHash.flatMap(env.blobs.url(for:))) // PDF page is the picture
        let withCover = try ItemEditor(database: env.db, blobs: env.blobs, clock: env.clock).setImage(png(), for: pdf.id)
        let cover = withCover.meta["preview_blob"]?.stringValue.flatMap(env.blobs.url(for:))
        #expect(actions.imageURL(for: withCover) == cover)
    }

    @Test func textItemHasNoImageLocation() throws {
        let (_, actions, _, _, capture) = try make()
        let text = try capture.capture(.plainText("hello"))
        #expect(actions.imageURL(for: text) == nil)
    }

    @Test func imageSlotMenuOffersBothWhenAnImageIsShown() {
        var shown = 0, copied = 0
        let slot = ItemImageSlot(image: NSImage(data: png()), isImageItem: true, canRemove: false,
                                 onImage: { _ in }, onRemove: {}, onOpen: {},
                                 onShowInFinder: { shown += 1 }, onCopyPath: { copied += 1 })
        #expect(slot.locationActionsAvailable)
        slot.onShowInFinder?()
        slot.onCopyPath?()
        #expect(shown == 1 && copied == 1)
        let empty = ItemImageSlot(image: nil, isImageItem: false, canRemove: false,
                                  onImage: { _ in }, onRemove: {}, onOpen: {})
        #expect(!empty.locationActionsAvailable)
    }
}
