import Foundation
import ToddCore

/// ファイルの読み書きを、画面を止めないように順番に行う。
actor TaskService {
    private let store: TaskStore

    init(store: TaskStore) {
        self.store = store
    }

    func perform<Value: Sendable>(_ work: @Sendable (TaskStore) throws -> Value) throws -> Value {
        try work(store)
    }

    /// ほかの読み書きを待たせずに行う。時間のかかる、ファイルのコピーに使う。
    nonisolated func performAside<Value: Sendable>(_ work: @escaping @Sendable (TaskStore) throws -> Value) async throws -> Value {
        try await Task.detached { [store] in try work(store) }.value
    }
}

/// フォルダの中の変更を監視する。
@MainActor
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let handler: @MainActor () -> Void

    /// 通知は、変更が0.2秒落ち着くごとにメインスレッドで届く。
    init(folder: URL, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            // メインキューで呼ばれる。ポインタは隔離の境界を越えられないので、値にして渡す。
            let address = UInt(bitPattern: info)
            MainActor.assumeIsolated {
                guard let pointer = UnsafeRawPointer(bitPattern: address) else { return }
                Unmanaged<FolderWatcher>.fromOpaque(pointer).takeUnretainedValue().handler()
            }
        }
        stream = FSEventStreamCreate(
            nil, callback, &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.2, FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        )
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }

    isolated deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}

/// CLIなど、ほかのプロセスからの変更通知を受け取る。
@MainActor
final class StateChangeObserver {
    private let handler: @MainActor () -> Void

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
            { _, info, _, _, _ in
                // Darwin通知はメインの実行ループに届く。
                let address = UInt(bitPattern: info)
                MainActor.assumeIsolated {
                    guard let pointer = UnsafeRawPointer(bitPattern: address) else { return }
                    Unmanaged<StateChangeObserver>.fromOpaque(pointer).takeUnretainedValue().handler()
                }
            },
            ChangeNotification.name as CFString, nil, .deliverImmediately
        )
    }

    isolated deinit {
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque()
        )
    }
}
