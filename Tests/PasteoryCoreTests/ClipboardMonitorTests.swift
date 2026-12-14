import AppKit
import Foundation
import PasteoryCore
import Testing
@testable import Pasteory

@Test @MainActor func openingThePanelFlushesCopiesBeforeThePollingTickAndDoesNotRecaptureOwnWrites() async throws {
    let suite = "ClipboardFlush." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    #expect(settings.enabledSourceCaptureApplications.isEmpty)
    let pasteboard = NSPasteboard(name: .init(suite)); defer { pasteboard.releaseGlobally() }
    var captures = [PasteboardCapture]()
    let monitor = ClipboardMonitor(pasteboard: pasteboard, settings: settings,
                                   sourceContextCapture: SourceContextCaptureCoordinator(settings: settings),
                                   onCapture: { captures.append($0) })
    monitor.start(); defer { monitor.stop() }
    pasteboard.clearContents(); pasteboard.setString("Copied immediately before opening", forType: .string)
    await monitor.flushPendingCapture()
    #expect(captures.count == 1)
    #expect(captures.first?.items.first?.representations.first?.data == Data("Copied immediately before opening".utf8))
    await monitor.flushPendingCapture(); #expect(captures.count == 1)
    pasteboard.clearContents(); pasteboard.setString("Pasteory's own write", forType: .string)
    monitor.markOwnWrite(changeCount: pasteboard.changeCount)
    await monitor.flushPendingCapture(); #expect(captures.count == 1)
    monitor.stop()
    pasteboard.clearContents(); pasteboard.setString("Monitoring is stopped", forType: .string)
    await monitor.flushPendingCapture(); #expect(captures.count == 1)
}

@Test @MainActor func aSlowClipboardCaptureDoesNotHoldThePanelOpenAndStillCompletesOnce() async throws {
    let suite = "ClipboardBoundedFlush." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let pasteboard = NSPasteboard(name: .init(suite)); defer { pasteboard.releaseGlobally() }
    var delivered = 0, settled = false
    let gate = ClipboardTestGate()
    let monitor = ClipboardMonitor(pasteboard: pasteboard, settings: settings,
                                   sourceContextCapture: SourceContextCaptureCoordinator(settings: settings),
                                   onCapture: { _ in await gate.wait(); delivered += 1 })
    monitor.onCaptureSettled = { settled = true }
    monitor.start(); defer { monitor.stop() }
    pasteboard.clearContents(); pasteboard.setString("Slow synthetic capture", forType: .string)
    let ready = await monitor.flushPendingCapture(maximumWait: .milliseconds(15))
    #expect(!ready && !settled && delivered == 0)
    await gate.open()
    #expect(await monitor.flushPendingCapture())
    #expect(delivered == 1 && settled)
}

@Test @MainActor func anOversizedCompanionRepresentationDoesNotDiscardTheCopiedText() async throws {
    let suite = "ClipboardOversized." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let pasteboard = NSPasteboard(name: .init(suite)); defer { pasteboard.releaseGlobally() }
    var captures = [PasteboardCapture]()
    let monitor = ClipboardMonitor(pasteboard: pasteboard, settings: settings,
                                   sourceContextCapture: SourceContextCaptureCoordinator(settings: settings),
                                   onCapture: { captures.append($0) })
    monitor.start(); defer { monitor.stop() }
    let item = NSPasteboardItem()
    let text = "Copied from a WebKit view with a large web archive"
    item.setString(text, forType: .string)
    item.setData(
        Data(count: CapturePolicy.default.maximumItemBytes + 1),
        forType: NSPasteboard.PasteboardType("com.example.large-companion")
    )
    pasteboard.clearContents()
    #expect(pasteboard.writeObjects([item]))
    await monitor.flushPendingCapture()
    #expect(captures.count == 1)
    let representations = try #require(captures.first?.items.first?.representations)
    #expect(representations.map(\.uti) == ["public.utf8-plain-text"])
    #expect(representations.first?.data == Data(text.utf8))
}

@Test @MainActor func webArchiveRepresentationsAreIgnoredEvenWhenTheyFitTheSizeLimit() async throws {
    let suite = "ClipboardWebArchive." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let pasteboard = NSPasteboard(name: .init(suite)); defer { pasteboard.releaseGlobally() }
    var captures = [PasteboardCapture]()
    let monitor = ClipboardMonitor(pasteboard: pasteboard, settings: settings,
                                   sourceContextCapture: SourceContextCaptureCoordinator(settings: settings),
                                   onCapture: { captures.append($0) })
    monitor.start(); defer { monitor.stop() }
    let item = NSPasteboardItem()
    let text = "Selected text from a WebKit page"
    item.setString(text, forType: .string)
    item.setString("<p>\(text)</p>", forType: .html)
    item.setData(Data(repeating: 1, count: 4 * 1024 * 1024),
                 forType: NSPasteboard.PasteboardType("com.apple.webarchive"))
    pasteboard.clearContents()
    #expect(pasteboard.writeObjects([item]))
    await monitor.flushPendingCapture()
    #expect(captures.count == 1)
    let representations = try #require(captures.first?.items.first?.representations)
    #expect(Set(representations.map(\.uti)) == ["public.utf8-plain-text", "public.html"])
    #expect(representations.first(where: { $0.uti == "public.utf8-plain-text" })?.data == Data(text.utf8))
}

@Test @MainActor func anItemWithOnlyOversizedRepresentationsIsStillIgnored() async throws {
    let suite = "ClipboardOversizedOnly." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let pasteboard = NSPasteboard(name: .init(suite)); defer { pasteboard.releaseGlobally() }
    var captures = [PasteboardCapture]()
    let monitor = ClipboardMonitor(pasteboard: pasteboard, settings: settings,
                                   sourceContextCapture: SourceContextCaptureCoordinator(settings: settings),
                                   onCapture: { captures.append($0) })
    monitor.start(); defer { monitor.stop() }
    let item = NSPasteboardItem()
    item.setData(
        Data(count: CapturePolicy.default.maximumItemBytes + 1),
        forType: NSPasteboard.PasteboardType("public.data")
    )
    pasteboard.clearContents()
    #expect(pasteboard.writeObjects([item]))
    await monitor.flushPendingCapture()
    #expect(captures.isEmpty)
}

private actor ClipboardTestGate {
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        opened = true; continuation?.resume(); continuation = nil
    }
}
