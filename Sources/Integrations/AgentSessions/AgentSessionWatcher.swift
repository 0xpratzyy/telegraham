import CoreServices
import Foundation

/// FSEvents watcher over an agent's session directories. A burst of writes
/// (an agent streaming a turn touches its file constantly) collapses to ONE
/// callback `debounce` seconds after the first event: a fixed window, not a
/// trailing one, so a busy session can't starve the sync forever.
final class AgentSessionWatcher: @unchecked Sendable {
    private let directories: [URL]
    private let debounce: TimeInterval
    private let queue = DispatchQueue(label: "pidgy.agent-session-watcher")
    private let onChange: @Sendable () -> Void
    private var stream: FSEventStreamRef?
    private var pending: DispatchWorkItem?

    init(directories: [URL], debounce: TimeInterval = 30, onChange: @escaping @Sendable () -> Void) {
        self.directories = directories
        self.debounce = debounce
        self.onChange = onChange
    }

    deinit { stop() }

    func start() {
        guard stream == nil else { return }
        let existing = directories.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<AgentSessionWatcher>.fromOpaque(info).takeUnretainedValue().eventArrived()
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(
            nil, callback, &context,
            existing.map(\.path) as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            2.0, flags
        ) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        FSEventStreamStart(created)
        stream = created
    }

    func stop() {
        queue.sync {
            pending?.cancel()
            pending = nil
        }
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    /// Runs on `queue`.
    private func eventArrived() {
        guard pending == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            self.onChange()
        }
        pending = item
        queue.asyncAfter(deadline: .now() + debounce, execute: item)
    }
}
