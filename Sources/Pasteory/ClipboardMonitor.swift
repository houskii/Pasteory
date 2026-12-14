import AppKit
import Foundation
import PasteoryCore

@MainActor
final class ClipboardMonitor {
    private let pasteboard: NSPasteboard
    private let settings: AppSettings
    private let sourceContextCapture: SourceContextCaptureCoordinator
    private let onCapture: (PasteboardCapture) async -> Void
    private var timer: Timer?
    private var lastChangeCount: Int
    private var ownChangeCounts = Set<Int>()
    private var observers = [NSObjectProtocol]()
    private var captureWork: Task<Void, Never>?
    private var pendingCaptureCount = 0
    var onCaptureSettled: (() -> Void)?
    private(set) var isRunning = false

    init(
        pasteboard: NSPasteboard = .general,
        settings: AppSettings,
        sourceContextCapture: SourceContextCaptureCoordinator,
        onCapture: @escaping (PasteboardCapture) async -> Void
    ) {
        self.pasteboard = pasteboard
        self.settings = settings
        self.sourceContextCapture = sourceContextCapture
        self.onCapture = onCapture
        self.lastChangeCount = pasteboard.changeCount
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.suspendTimer() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.resumeAfterWake() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.suspendTimer() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.resumeAfterWake() }
        })
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        lastChangeCount = pasteboard.changeCount
        schedule(after: settings.clipboardPollingInterval.rawValue)
    }

    func stop() {
        isRunning = false
        timer?.invalidate(); timer = nil
    }

    func markOwnWrite(changeCount: Int) {
        ownChangeCounts.insert(changeCount)
        if ownChangeCounts.count > 20 { ownChangeCounts = Set(ownChangeCounts.sorted().suffix(10)) }
    }

    private func suspendTimer() { timer?.invalidate(); timer = nil }

    private func resumeAfterWake() {
        guard isRunning else { return }
        lastChangeCount = pasteboard.changeCount
        schedule(after: settings.clipboardPollingInterval.rawValue)
    }

    private func schedule(after interval: TimeInterval) {
        timer?.invalidate()
        guard isRunning else { return }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timer?.tolerance = min(0.1, interval * 0.1)
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    private func tick() {
        defer { schedule(after: settings.clipboardPollingInterval.rawValue) }
        capturePendingChanges()
    }

    /// The hotkey checks the pasteboard before activating Pasteory, so a copy
    /// made between polling ticks is ready for the panel's first frame.
    @discardableResult
    func flushPendingCapture(maximumWait: Duration? = nil) async -> Bool {
        guard isRunning else { return true }
        capturePendingChanges()
        if let maximumWait {
            let deadline = ContinuousClock.now.advanced(by: maximumWait)
            while pendingCaptureCount > 0, ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(3))
            }
        } else { await captureWork?.value }
        return pendingCaptureCount == 0
    }

    private func capturePendingChanges() {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        if ownChangeCounts.remove(count) != nil { return }
        guard settings.monitoringEnabled else { return }

        let sourceApp = NSWorkspace.shared.frontmostApplication
        let bundle = sourceApp?.bundleIdentifier
        let policy = settings.capturePolicy
        guard bundle.map({ !policy.excludedBundleIdentifiers.contains($0) }) ?? true else { return }
        guard let pasteboardItems = pasteboard.pasteboardItems, !pasteboardItems.isEmpty else { return }
        let allTypes = Set(pasteboardItems.flatMap { $0.types.map(\.rawValue) })
        guard policy.excludedPasteboardTypes.isDisjoint(with: allTypes) else { return }

        var capturedItems = [CapturedItem]()
        for (index, item) in pasteboardItems.enumerated() {
            var representations = [CapturedRepresentation]()
            for type in item.types where !policy.excludedPasteboardTypes.contains(type.rawValue)
                && !policy.ignoredRepresentationTypes.contains(type.rawValue) {
                guard let data = item.data(forType: type) else { continue }
                // Pasteboards often carry several alternatives for the same copy.
                // Skip only a representation that exceeds the capture budget so a
                // huge companion format (for example WebKit's web archive) does not
                // discard the small text/HTML representations alongside it.
                if data.count > policy.maximumItemBytes { continue }
                representations.append(CapturedRepresentation(uti: type.rawValue, data: data))
            }
            if !representations.isEmpty { capturedItems.append(CapturedItem(order: index, representations: representations)) }
        }
        guard !capturedItems.isEmpty else { return }
        let source = ClipSource(
            appName: sourceApp?.localizedName ?? L10n.tr("未知来源"),
            bundleIdentifier: bundle,
            processIdentifier: sourceApp?.processIdentifier,
            confidence: bundle == nil ? .unknown : .high
        )
        let capturedAt = Date()
        let copiedText = capturedItems.lazy.flatMap(\.representations).first(where: {
            ["public.utf8-plain-text", "public.text", "NSStringPboardType", "public.url"].contains($0.uti)
        }).flatMap { String(data: $0.data, encoding: .utf8) } ?? ""
        let previous = captureWork
        pendingCaptureCount += 1
        captureWork = Task {
            defer {
                pendingCaptureCount -= 1
                if pendingCaptureCount == 0 { onCaptureSettled?() }
            }
            let context = await sourceContextCapture.captureContext(for: source, copiedText: copiedText, capturedAt: capturedAt)
            let effectiveSource: ClipSource
            if context?.strategyIdentifier == "chrome.extension.web-context.v1",
               SourceCaptureApplication.application(for: source.bundleIdentifier) != .chrome {
                effectiveSource = ClipSource(appName: "Google Chrome", bundleIdentifier: "com.google.Chrome", confidence: .high)
            } else {
                effectiveSource = source
            }
            await previous?.value
            await onCapture(PasteboardCapture(
                items: capturedItems,
                source: effectiveSource,
                capturedAt: capturedAt,
                sourceContext: context
            ))
        }
    }
}
