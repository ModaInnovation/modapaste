import AppKit
import Carbon.HIToolbox
import Combine
import Foundation
import ModaHotKey

/// 有待粘贴内容时临时注册，常规快捷键设置仍由 HotKeyCenter 管理。
@MainActor
final class StackCommandV: ObservableObject {
    static let combo = KeyCombo(code: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey), name: "V")
    @Published private(set) var targetPID: pid_t?
    private let backend: any HotKeyRegistrationBackend
    private var token: HotKeyRegistrationToken?
    private var pending = 0
    private var task: Task<Void, Never>?

    init(backend: any HotKeyRegistrationBackend) {
        self.backend = backend
    }

    func update(target: pid_t, paste: @escaping @MainActor (pid_t) async -> Bool) {
        guard target != targetPID else { return }
        stop()
        guard !backend.isReservedBySystem(Self.combo) else { return }
        let status = backend.installHandler { [weak self] _ in
            guard let self, self.targetPID == target else { return }
            self.enqueue { await paste(target) }
        }
        guard status == noErr else { return }
        guard case .success(let token) = backend.register(Self.combo) else {
            backend.removeHandler()
            return
        }
        self.token = token
        targetPID = target
    }

    func stop() {
        task?.cancel()
        task = nil
        pending = 0
        guard let token else { return }
        backend.unregister(token)
        backend.removeHandler()
        self.token = nil
        targetPID = nil
    }

    private func enqueue(_ paste: @escaping @MainActor () async -> Bool) {
        pending += 1
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.pending > 0 {
                self.pending -= 1
                guard await paste() else { break }
            }
            guard !Task.isCancelled else { return }
            self.pending = 0
            self.task = nil
        }
    }

    func waitForPendingPaste() async {
        await task?.value
    }
}

/// 按键投递和应用读取剪贴板是异步的。连按时，到上一项被请求后才允许改写剪贴板。
final class StackPasteRead {
    private let signal = AsyncStream<Void>.makeStream()

    func write(_ objects: [NSPasteboardWriting], to board: NSPasteboard) -> Bool {
        board.writeObjects(objects.map { PromisedItem(source: $0, read: signal.continuation) })
    }

    func waitForRead() async {
        // 目标可能不支持该格式。超时后允许继续操作。
        let timeout = Task {
            try await Task.sleep(for: .milliseconds(800))
            signal.continuation.finish()
        }
        var iterator = signal.stream.makeAsyncIterator()
        _ = await iterator.next()
        timeout.cancel()
        // 首次请求可能来自剪贴板预读，编辑器还可能继续取富文本或多个文件。
        try? await Task.sleep(for: .milliseconds(120))
    }

    private final class PromisedItem: NSObject, NSPasteboardWriting {
        let source: NSPasteboardWriting
        let read: AsyncStream<Void>.Continuation

        init(source: NSPasteboardWriting, read: AsyncStream<Void>.Continuation) {
            self.source = source
            self.read = read
        }

        func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
            source.writableTypes(for: pasteboard)
        }

        func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
            .promised
        }

        func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
            guard let value = source.pasteboardPropertyList(forType: type) else { return nil }
            read.finish()
            return value
        }
    }
}
