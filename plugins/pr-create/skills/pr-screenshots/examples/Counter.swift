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
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let frame = NSRect(x: 0, y: 0, width: 760, height: 400)
        let window = NSWindow(contentRect: frame,
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Click demo"
        let counter = Counter()
        let content = NSHostingView(rootView: Demo(counter: counter))
        window.contentView = content
        window.center()
        window.orderBack(nil)
        app.run()
    }
}
