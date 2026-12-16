import AppKit
import ScreenCaptureKit

// 画面遷移や分割ペインのレイアウトがカーソルの重なり順や位置を変えないよう、
// テスト用の固定サイズのウインドウではアプリのビューをこの中に置く。
@MainActor
final class RecordingContainer: NSView {
    convenience init(content: NSView, frame: NSRect) {
        self.init(frame: frame)
        content.frame = bounds
        addSubview(content)
    }
}

@available(macOS 15, *)
@MainActor
func recordWindow(_ window: NSWindow, to url: URL, events: RecordingEvents = RecordingEvents(),
                  actions: @escaping @MainActor @Sendable (DemoMouse) async throws -> Void) async throws {
    guard url.isFileURL, url.pathExtension == "mp4", !FileManager.default.fileExists(atPath: url.path) else {
        throw RecordingError.invalidOutput
    }
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    guard let view = window.contentView as? RecordingContainer, window.isVisible,
          let target = content.windows.first(where: { $0.windowID == window.windowNumber }) else {
        throw RecordingError.windowUnavailable
    }

    guard !view.subviews.contains(where: { $0 is DemoMouse }) else {
        throw RecordingError.alreadyRecording
    }

    let filter = SCContentFilter(desktopIndependentWindow: target)
    let config = SCStreamConfiguration()
    // H.264 用に縦横を偶数にそろえる。
    config.width = Int(target.frame.width) & ~1
    config.height = Int(target.frame.height) & ~1
    config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    config.ignoreShadowsSingleWindow = true
    // テスト用のイベントはシステムのカーソルを動かさない。二重に映さないようにする。
    config.showsCursor = false
    let file = SCRecordingOutputConfiguration()
    file.outputURL = url
    defer { withExtendedLifetime(events) {} }
    let stream = SCStream(filter: filter, configuration: config, delegate: events)
    let output = SCRecordingOutput(configuration: file, delegate: events)
    try stream.addRecordingOutput(output)

    let mouse = DemoMouse(frame: view.bounds)
    let acceptsMoves = window.acceptsMouseMovedEvents
    window.acceptsMouseMovedEvents = true
    view.addSubview(mouse)
    defer {
        mouse.removeFromSuperview()
        window.acceptsMouseMovedEvents = acceptsMoves
    }
    try await stream.startCapture()
    do {
        var iterator = events.updates.stream.makeAsyncIterator()
        guard try await iterator.next() != nil else { throw RecordingError.interrupted }
        // 録画の中断が先なら、ファイルを閉じる操作で原因を上書きせず、以降の操作をキャンセルする。
        enum Completion { case actions, recording }
        let updates = events.updates.stream
        try await withThrowingTaskGroup(of: Completion.self) { group in
            group.addTask {
                for try await _ in updates {}
                return .recording
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(700))
                try await actions(mouse)
                try await Task.sleep(for: .seconds(1))
                return .actions
            }
            guard try await group.next() == .actions else { throw RecordingError.interrupted }
            try Task.checkCancellation()
            try stream.removeRecordingOutput(output)
            // ファイルが閉じられる前にテストアプリを終了すると末尾が欠ける。
            try await group.waitForAll()
            try Task.checkCancellation()
        }
    } catch {
        try? await stream.stopCapture()
        throw error
    }
    try await stream.stopCapture()
}

private enum RecordingError: Error {
    case alreadyRecording, invalidOutput, windowUnavailable, interrupted, outsideContent
}

@available(macOS 15, *)
final class RecordingEvents: NSObject, SCRecordingOutputDelegate, SCStreamDelegate {
    nonisolated let updates = AsyncThrowingStream<Void, Error>.makeStream()

    nonisolated func recordingOutputDidStartRecording(_ output: SCRecordingOutput) {
        updates.continuation.yield(())
    }

    nonisolated func recordingOutputDidFinishRecording(_ output: SCRecordingOutput) {
        updates.continuation.finish()
    }

    nonisolated func fail(_ error: Error) {
        updates.continuation.finish(throwing: error)
    }

    nonisolated func recordingOutput(_ output: SCRecordingOutput, didFailWithError error: Error) {
        fail(error)
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        fail(error)
    }
}

@available(macOS 15, *)
@MainActor
final class DemoMouse: NSView {
    private lazy var point = CGPoint(x: min(40, bounds.midX), y: min(40, bounds.midY))
    private var pressed = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        if pressed {
            let ring = NSBezierPath(ovalIn: NSRect(x: point.x - 20, y: point.y - 20, width: 40, height: 40))
            NSColor.systemOrange.withAlphaComponent(0.3).setFill()
            ring.fill()
            NSColor.systemOrange.setStroke()
            ring.lineWidth = 4
            ring.stroke()
        }
        let cursor = NSCursor.arrow
        // PR の縮小表示でも見える大きさにし、矢印の先端はイベントの座標に合わせる。
        let scale: CGFloat = 1.5
        let origin = CGPoint(x: point.x - cursor.hotSpot.x * scale, y: point.y - cursor.hotSpot.y * scale)
        let size = CGSize(width: cursor.image.size.width * scale, height: cursor.image.size.height * scale)
        cursor.image.draw(in: NSRect(origin: origin, size: size), from: .zero,
                          operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func event(_ type: NSEvent.EventType) throws -> NSEvent {
        try Task.checkCancellation()
        guard let window, window.isVisible, bounds.contains(point),
              let event = NSEvent.mouseEvent(with: type, location: convert(point, to: nil),
                                             modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: type == .mouseMoved ? 0 : 1, pressure: 0) else {
            throw RecordingError.outsideContent
        }
        return event
    }

    func move(x: CGFloat, y: CGFloat) async throws {
        guard bounds.contains(CGPoint(x: x, y: y)) else { throw RecordingError.outsideContent }
        let start = point
        let dx = x - start.x, dy = y - start.y
        let duration = max(0.4, min(1, hypot(dx, dy) / 800))
        let clock = ContinuousClock()
        let begin = clock.now
        while true {
            let t = min(1, (clock.now - begin) / .seconds(duration))
            let ease = t * t * (3 - 2 * t)
            point = CGPoint(x: start.x + ease * dx, y: start.y + ease * dy)
            needsDisplay = true
            NSApp.postEvent(try event(.mouseMoved), atStart: false)
            if t == 1 { break }
            try await Task.sleep(for: .milliseconds(16))
        }
        try await Task.sleep(for: .milliseconds(180))
    }

    func click(x: CGFloat, y: CGFloat) async throws {
        try await move(x: x, y: y)
        pressed = true
        needsDisplay = true
        defer {
            pressed = false
            needsDisplay = true
        }
        // クリックで画面が切り替わる場合も、遷移前の対象に輪を重ねる。
        try await Task.sleep(for: .milliseconds(120))
        let down = try event(.leftMouseDown)
        let up = try event(.leftMouseUp)
        // アプリのローカルモニタを通し、NSButton の押下中にも mouseUp を受け取れるようにする。
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        try await Task.sleep(for: .milliseconds(400))
    }
}
