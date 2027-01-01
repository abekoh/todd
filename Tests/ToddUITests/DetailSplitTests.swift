import AppKit
import SwiftUI
import Testing
@testable import ToddCore
@testable import ToddUI

@Suite(.serialized) struct DetailSplitTests {
    @Test("幅が変わっても、左の比率を保つ", arguments: [(1000.0, 300.0), (2000.0, 600.0)])
    func keepsRatio(total: Double, left: Double) {
        #expect(DetailSplit.leftWidth(total: total, ratio: 0.3) == left)
    }

    @Test("左右とも、最小の幅より狭くしない", arguments: [(0.1, 200.0), (-1.0, 200.0), (0.9, 400.0), (2.0, 400.0)])
    func keepsMinimum(ratio: Double, left: Double) {
        #expect(DetailSplit.leftWidth(total: 600, ratio: ratio) == left)
    }

    @Test("両方に最小の幅を確保できなければ、半々にする", arguments: [400.0, 300.0, 0.0])
    func splitsEvenlyWhenNarrow(total: Double) {
        #expect(DetailSplit.leftWidth(total: total, ratio: 0.8) == total / 2)
        #expect(!DetailSplit.canResize(total: total))
    }

    /// 線の左右にはみ出した範囲でも、隣の欄に隠れずにつかめることを、実際のイベントで確かめる。
    @MainActor
    @Test("境目の線をドラッグすると、比率を記憶する", arguments: [-3.0, 0.0, 3.0])
    func dragsDivider(offset: Double) async throws {
        let scratch = try Scratch()
        let item = try scratch.store.add(title: "幅を変える")
        try scratch.store.selectTask(item.id)
        let model = try AppModel(
            store: scratch.store, defaults: scratch.defaults, chat: ChatController(tasks: scratch.store, loadEnvironment: { [:] }),
            timeline: TimelineController(paths: scratch.store.paths, loadEnvironment: { [:] })
        )
        await model.start()
        #expect(await eventually { model.editor.document == .task(item.id) })

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1001, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: TaskDetailView(model: model, item: item).defaultAppStorage(scratch.defaults))
        window.setContentSize(NSSize(width: 1001, height: 400))
        window.orderFront(nil)
        window.layoutIfNeeded()
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        func drag(from start: Double, to end: Double) async throws {
            let steps: [(NSEvent.EventType, Double)] = [
                (.leftMouseDown, start), (.leftMouseDragged, (start + end) / 2), (.leftMouseDragged, end), (.leftMouseUp, end),
            ]
            for (type, x) in steps {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: 200), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
                window.sendEvent(event)
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        /// 比率を記憶しても、線が動くのは次に配置するときなので、次につかむ前に待つ。
        func dividerIsAt(_ x: Double) -> Bool {
            func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
            return views(window.contentView!).contains { $0 is NSScrollView && abs($0.convert($0.bounds, to: nil).minX - x) <= 1 }
        }
        func ratio() -> Double { scratch.defaults.double(forKey: "taskDetailRatio") }

        try await drag(from: 500.5 + offset, to: 300.5 + offset)
        #expect(await eventually { abs(ratio() - 0.3) < 0.001 })
        #expect(await eventually { dividerIsAt(301) })
        try await drag(from: 300.5 + offset, to: 950 + offset)
        #expect(await eventually { abs(ratio() - 0.8) < 0.001 })

        // 狭くて動かせない幅では、記憶した比率を変えない。
        window.setContentSize(NSSize(width: 381, height: 400))
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        try await drag(from: 190.5 + offset, to: 100)
        #expect(abs(ratio() - 0.8) < 0.001)
    }
}
