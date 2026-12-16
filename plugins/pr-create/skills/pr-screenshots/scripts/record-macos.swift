import AppKit
import ScreenCaptureKit
import Synchronization

// record-macos PID out.mp4 move:40,60 click:526,320 wait:700 click:267,320
// 座標はタイトルバーを含むウインドウの左上からのポイント。待ち時間はミリ秒。
private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

enum Step {
    case move(CGPoint, click: Bool)
    case wait(Int)

    init(_ text: String) throws {
        let fields = text.components(separatedBy: ":")
        guard fields.count == 2 else { throw Failure("不正な操作: " + text) }
        if fields[0] == "wait", let ms = Int(fields[1]), (1...60000).contains(ms) {
            self = .wait(ms)
            return
        }
        let xy = fields[1].components(separatedBy: ",")
        guard ["move", "click"].contains(fields[0]), xy.count == 2,
              let x = Int(xy[0]), let y = Int(xy[1]) else { throw Failure("不正な操作: " + text) }
        self = .move(CGPoint(x: x, y: y), click: fields[0] == "click")
    }
}

struct Target: Equatable {
    let pid: pid_t
    let id: Int
    let size: CGSize

    init(_ pid: pid_t) throws {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]]
        let matches = list?.filter { $0["kCGWindowOwnerPID"] as? pid_t == pid && $0["kCGWindowLayer"] as? Int == 0 }
        guard let matches, matches.count == 1, let w = matches.first,
              let id = w["kCGWindowNumber"] as? Int, id > 0,
              let bounds = w["kCGWindowBounds"] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else {
            throw Failure("指定 PID の通常ウインドウを 1 枚だけ表示してください")
        }
        self.pid = pid
        self.id = id
        size = frame.size
    }

    func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> CGEvent {
        // 他プロセスのウインドウ番号を持つ NSEvent では、CGEvent への変換時に主画面の高さで
        // Y 軸が反転する。送信先で左上基準の位置に戻るようにし、グローバル座標は設定しない。
        let location = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                            timestamp: uptime(), windowNumber: id, context: nil, eventNumber: 0,
                                            clickCount: type == .mouseMoved ? 0 : 1,
                                            pressure: type == .leftMouseDown ? 1 : 0)?.cgEvent else {
            throw Failure("マウスイベントを生成できません")
        }
        event.flags = []
        return event
    }
}

// ScreenCaptureKit の映像 PTS と同じホストクロックで操作時刻を記録する。
func uptime() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

private func checkEncoder(in dir: URL) throws {
    // エンコーダーの有無だけでなく、この出力先で MP4 を書いて読めるかも操作前に試す。
    let test = dir.appendingPathComponent("test.mp4")
    for arguments in [
        ["ffmpeg", "-v", "error", "-nostdin", "-f", "rawvideo", "-s", "16x16", "-pix_fmt", "yuv420p",
         "-i", "/dev/zero", "-frames:v", "1", "-c:v", "libx264", test.path],
        ["ffprobe", "-v", "error", test.path]
    ] {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        tool.arguments = arguments
        try tool.run()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else { throw Failure("ffmpeg (libx264) と ffprobe の動作を確認してください") }
    }
}

// 実ポインタは動かさず、送信したイベントにだけ動画内の矢印と輪を重ねる。
struct Overlay {
    let start: Double
    var marks: [(Double, CGPoint, Bool)] = []

    mutating func mark(_ point: CGPoint, pressed: Bool = false) {
        marks.append((uptime(), point, pressed))
    }

    @available(macOS 15, *)
    fileprivate func export(in dir: URL, size: CGSize, endUptime: Double, events: RecordingEvents) throws {
        func run(_ tool: Process) throws {
            try tool.run()
            while tool.isRunning {
                Thread.sleep(forTimeInterval: 0.05)
                if events.cancelled.withLock({ $0 }) {
                    if tool.isRunning { kill(tool.processIdentifier, SIGKILL) }
                    tool.waitUntilExit()
                    throw Failure("書き出しを中断しました")
                }
            }
        }
        let movie = dir.appendingPathComponent("capture.mp4")
        func probeVideo(_ url: URL) throws -> (width: Double, height: Double, duration: Double) {
            let probe = Process()
            let pipe = Pipe()
            probe.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            probe.arguments = ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                               "stream=width,height,duration", "-of", "csv=p=0", url.path]
            probe.standardOutput = pipe
            try run(probe)
            let info = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").compactMap { Double($0) }
            guard probe.terminationStatus == 0, info.count == 3 else { throw Failure("動画を確認できません") }
            return (info[0], info[1], info[2])
        }
        let duration = endUptime - start
        let input = try probeVideo(movie)
        // 最後の静止区間 (900ms) の末尾に限ってフレーム不足を許容し、最後の絵で補う。
        guard input.duration >= duration - 0.5, input.duration <= duration + 0.25,
              [1.0, 2.0].contains(where: { abs(input.width - size.width * $0) <= 1 && abs(input.height - size.height * $0) <= 1 })
        else { throw Failure("録画範囲または長さが不正です: \(input)、指定 \(size)、経過 \(duration) 秒") }

        var commands = ""
        for (index, mark) in marks.enumerated() {
            let (timestamp, point, pressed) = mark
            let time = index == 0 ? 0 : timestamp - start
            let x = Int(point.x.rounded()), y = Int(point.y.rounded())
            commands += "\(time) overlay@pointer x \(x - 32), overlay@pointer y \(y - 32), "
            commands += "overlay@ring x \(pressed ? x - 32 : -64), overlay@ring y \(y - 32);\n"
        }
        try commands.write(to: dir.appendingPathComponent("events.txt"), atomically: true, encoding: .utf8)
        for name in ["pointer", "ring"] {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw Failure("描画失敗") }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            if name == "pointer" {
                let arrow = NSBezierPath()
                arrow.move(to: CGPoint(x: 32, y: 32))
                for (x, y) in [(32, 7), (39, 13), (43, 3), (48, 5), (44, 15), (53, 15)] {
                    arrow.line(to: CGPoint(x: x, y: y))
                }
                arrow.close()
                NSColor.black.setFill()
                arrow.fill()
                NSColor.white.setStroke()
                arrow.lineWidth = 2
                arrow.lineJoinStyle = .round
                arrow.stroke()
            } else {
                let ring = NSBezierPath(ovalIn: CGRect(x: 10, y: 10, width: 44, height: 44))
                NSColor.orange.setStroke()
                ring.lineWidth = 4
                ring.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()
            try bitmap.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name + ".png"))
        }
        let encoder = Process()
        encoder.currentDirectoryURL = dir
        encoder.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let filter = "[0:v]fps=60,tpad=stop_mode=clone:stop_duration=0.5,scale=\(Int(size.width)):\(Int(size.height)),sendcmd=f=events.txt[base];" +
            "[base][1:v]overlay@ring=x=-64[marked];[marked][2:v]overlay@pointer=x=-64," +
            "pad=ceil(iw/2)*2:ceil(ih/2)*2"
        encoder.arguments = ["ffmpeg", "-loglevel", "error", "-xerror", "-nostdin", "-i", "capture.mp4",
                             "-i", "ring.png", "-i", "pointer.png", "-filter_complex", filter,
                             "-t", String(duration), "-an", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-movflags", "+faststart", "demo.mp4"]
        try run(encoder)
        guard encoder.terminationStatus == 0,
              try probeVideo(dir.appendingPathComponent("demo.mp4")).duration >= duration - 0.1 else {
            throw Failure("ffmpeg による動画の書き出しに失敗しました")
        }
    }
}

@available(macOS 15, *)
private final class RecordingEvents: NSObject, SCRecordingOutputDelegate, SCStreamDelegate, SCStreamOutput, Sendable {
    let updates = AsyncThrowingStream<Double, Error>.makeStream()
    let stopped = Mutex(false)
    let cancelled = Mutex(false)

    func checkCancellation() throws {
        if cancelled.withLock({ $0 }) { throw Failure("中断しました") }
    }

    func timeout() -> Task<Void, Error> {
        Task {
            try await Task.sleep(for: .seconds(10))
            fail(Failure("録画出力の応答がありません"))
        }
    }

    private let startup = Mutex((recording: false, pts: Double?.none))

    private func notifyStart(pts: Double? = nil) {
        let start = startup.withLock { state -> Double? in
            if let pts {
                guard state.pts == nil else { return nil }
                state.pts = pts
            } else {
                state.recording = true
            }
            return state.recording ? state.pts : nil
        }
        if let start { updates.continuation.yield(start) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              info.first?[.status] as? Int == SCFrameStatus.complete.rawValue else { return }
        let pts = sample.presentationTimeStamp.seconds
        guard pts.isFinite else { return }
        notifyStart(pts: pts)
    }

    func recordingOutputDidStartRecording(_ output: SCRecordingOutput) {
        notifyStart()
    }

    func recordingOutputDidFinishRecording(_ output: SCRecordingOutput) {
        stopped.withLock { $0 = true }
        updates.continuation.finish()
    }

    func fail(_ error: Error) {
        stopped.withLock { $0 = true }
        updates.continuation.finish(throwing: error)
    }

    func recordingOutput(_ output: SCRecordingOutput, didFailWithError error: Error) {
        fail(error)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        fail(error)
    }
}

@available(macOS 15, *)
@MainActor
func record(pid: pid_t, out: URL, steps: [Step]) async throws {
    let files = FileManager.default
    guard out.pathExtension == "mp4", !files.fileExists(atPath: out.path) else {
        throw Failure("未使用の .mp4 を指定してください")
    }
    guard CGPreflightScreenCaptureAccess(), CGPreflightPostEventAccess() else {
        throw Failure("画面収録とアクセシビリティの許可が必要です")
    }
    let target = try Target(pid)
    let bounds = CGRect(origin: .zero, size: target.size)
    for case let .move(point, _) in steps {
        guard bounds.contains(point) else { throw Failure("録画範囲外: \(point)") }
    }
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    guard let window = content.windows.first(where: { $0.windowID == target.id && $0.owningApplication?.processID == pid })
    else { throw Failure("対象ウインドウを見つけられません") }
    let temp = out.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: temp) }
    try checkEncoder(in: temp)
    let config = SCStreamConfiguration()
    config.width = Int(bounds.width) & ~1
    config.height = Int(bounds.height) & ~1
    config.showsCursor = false
    config.ignoreShadowsSingleWindow = true
    config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    let events = RecordingEvents()
    let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: events)
    let file = SCRecordingOutputConfiguration()
    file.outputFileType = .mp4
    file.outputURL = temp.appendingPathComponent("capture.mp4")
    let output = SCRecordingOutput(configuration: file, delegate: events)
    try stream.addStreamOutput(events, type: .screen, sampleHandlerQueue: DispatchQueue(label: "first-frame"))
    try stream.addRecordingOutput(output)
    let signals = [SIGINT, SIGTERM].map { number in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        signal(number, SIG_IGN)
        source.setEventHandler { @Sendable in
            events.cancelled.withLock { $0 = true }
            events.fail(Failure("中断しました"))
        }
        source.resume()
        return source
    }
    defer { signals.forEach { $0.cancel() } }
    try await stream.startCapture()
    var iterator = events.updates.stream.makeAsyncIterator()
    let overlay: Overlay
    let end: Double
    do {
        // 出力の開始通知が来るまでは、対象アプリを操作しない。
        let timeout = events.timeout()
        defer { timeout.cancel() }
        guard let start = try await iterator.next() else { throw Failure("録画を開始できません") }
        guard start > 0, start <= uptime() else { throw Failure("映像の時刻が不正です") }
        timeout.cancel()
        overlay = try await operate(target, steps, start: start, events: events)
        end = uptime()
        try stream.removeRecordingOutput(output)
        let finishTimeout = events.timeout()
        defer { finishTimeout.cancel() }
        _ = try await iterator.next()
    } catch {
        try? await stream.stopCapture()
        throw error
    }
    try await stream.stopCapture()
    try events.checkCancellation()
    try overlay.export(in: temp, size: target.size, endUptime: end, events: events)
    let result = temp.appendingPathComponent("demo.mp4")
    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: result.path)
    try events.checkCancellation()
    try files.moveItem(at: result, to: out)
}

@available(macOS 15, *)
@MainActor
private func operate(_ target: Target, _ steps: [Step], start: Double, events: RecordingEvents) async throws -> Overlay {
    let pid = target.pid
    let bounds = CGRect(origin: .zero, size: target.size)
    func check() throws {
        guard !events.stopped.withLock({ $0 }),
              try Target(pid) == target else { throw Failure("録画中断またはウインドウの変更") }
    }
    func pause(_ ms: Int) async throws {
        let end = uptime() + Double(ms) / 1000
        while uptime() < end {
            try check()
            try await Task.sleep(for: .seconds(max(0, min(0.05, end - uptime()))))
        }
    }
    var cursor = CGPoint(x: min(48, bounds.midX), y: min(60, bounds.midY))
    var overlay = Overlay(start: start)
    try await pause(700)
    overlay.mark(cursor)
    for step in steps {
        switch step {
        case let .wait(ms): try await pause(ms)
        case let .move(point, click):
            let dx = point.x - cursor.x, dy = point.y - cursor.y
            let duration = max(0.5, min(1, hypot(dx, dy) / 700))
            let begin = uptime()
            while true {
                try check()
                let t = min(1, (uptime() - begin) / duration)
                let ease = t * t * (3 - 2 * t)
                let here = CGPoint(x: cursor.x + dx * ease, y: cursor.y + dy * ease)
                try target.event(.mouseMoved, at: here).postToPid(pid)
                overlay.mark(here)
                if t == 1 { break }
                try await Task.sleep(for: .milliseconds(16))
            }
            cursor = point
            if click {
                try await pause(240)
                let down = try target.event(.leftMouseDown, at: point)
                let up = try target.event(.leftMouseUp, at: point)
                try check()
                down.postToPid(pid)
                up.postToPid(pid)
                overlay.mark(point, pressed: true)
                try await pause(510)
                overlay.mark(point)
            }
        }
    }
    try await pause(900)
    try check()
    return overlay
}

do {
    let args = CommandLine.arguments
    guard args.count >= 4, let pid = pid_t(args[1]), pid > 0 else {
        throw Failure("使い方: record-macos PID out.mp4 click:526,320 wait:700 click:267,320")
    }
    guard #available(macOS 15, *) else { throw Failure("macOS 15 以上が必要です") }
    try await record(pid: pid, out: URL(fileURLWithPath: args[2]), steps: args.dropFirst(3).map(Step.init))
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
