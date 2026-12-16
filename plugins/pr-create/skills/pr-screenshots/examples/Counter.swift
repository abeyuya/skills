import SwiftUI

@MainActor @Observable
private final class Counter {
    var count = 0
}

private struct Demo: View {
    let counter: Counter

    var body: some View {
        VStack(spacing: 22) {
            Text("カウンター").font(.title2).foregroundStyle(.secondary)
            Text("\(counter.count)").font(.system(size: 82, weight: .bold, design: .rounded))
            HStack(spacing: 120) {
                Button("リセット") { counter.count = 0 }.frame(width: 140)
                Button("1 を追加") { counter.count += 1 }.buttonStyle(.borderedProminent).frame(width: 140)
            }.controlSize(.extraLarge)
        }.frame(width: 760, height: 400)
    }
}

@main
enum Example {
    private enum SimulatedFailure: Error { case interrupted }

    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let frame = NSRect(x: 0, y: 0, width: 760, height: 400)
        let window = NSWindow(contentRect: frame,
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Click demo"
        let counter = Counter()
        let content = NSHostingView(rootView: Demo(counter: counter))
        window.contentView = RecordingContainer(content: content, frame: frame)
        window.center()
        window.makeKeyAndOrderFront(nil)
        let interrupt = CommandLine.arguments.contains("--interrupt")
        let url = URL(fileURLWithPath: interrupt ? "interrupted.mp4" : "demo.mp4")
        let events = RecordingEvents()
        Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(600))
                try await recordWindow(window, to: url, events: events) { mouse in
                    try await mouse.click(x: 528, y: 290)
                    precondition(counter.count == 1)
                    if interrupt { events.fail(SimulatedFailure.interrupted) }
                    try await Task.sleep(for: .milliseconds(650))
                    try await mouse.click(x: 268, y: 290)
                    precondition(counter.count == 0)
                }
                precondition(!interrupt)
                exit(0)
            } catch SimulatedFailure.interrupted {
                precondition(interrupt && counter.count == 1)
                print("録画中断後のリセットなし。元のエラーを確認")
                exit(0)
            } catch {
                print(error)
                exit(1)
            }
        }
        app.run()
    }
}
