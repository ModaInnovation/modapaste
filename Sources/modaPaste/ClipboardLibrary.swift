import AppKit
import Combine
import Foundation

@MainActor
final class ClipboardLibrary: ObservableObject {
    @Published private(set) var items: [PasteItem] = []
    @Published var isPaused: Bool {
        didSet {
            defaults.set(isPaused, forKey: Keys.paused)
        }
    }
    @Published var persistsHistory: Bool {
        didSet {
            defaults.set(persistsHistory, forKey: Keys.persistsHistory)
            if persistsHistory { save() }
            else { defaults.removeObject(forKey: Keys.history) }
        }
    }
    @Published var capacity: Int {
        didSet {
            let clamped = min(max(capacity, 20), 500)
            if capacity != clamped {
                capacity = clamped
                return
            }
            defaults.set(capacity, forKey: Keys.capacity)
            trim()
            save()
        }
    }

    private enum Keys {
        static let history = "modaPaste.history"
        static let paused = "modaPaste.paused"
        static let persistsHistory = "modaPaste.persistsHistory"
        static let capacity = "modaPaste.capacity"
    }

    private let defaults: UserDefaults
    private let pasteboard = NSPasteboard.general
    private var poller: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isPaused = defaults.bool(forKey: Keys.paused)
        persistsHistory = defaults.object(forKey: Keys.persistsHistory) as? Bool ?? true
        capacity = defaults.object(forKey: Keys.capacity) as? Int ?? 200
        load()
    }

    func start() {
        guard poller == nil else { return }
        lastChangeCount = pasteboard.changeCount
        poller = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.captureIfNeeded() }
        }
    }

    func stop() {
        poller?.invalidate()
        poller = nil
    }

    func filtered(query: String, filter: PasteFilter) -> [PasteItem] {
        items.filter { item in
            let passesFilter: Bool
            switch filter {
            case .all: passesFilter = true
            case .pinned: passesFilter = item.isPinned
            case .text: passesFilter = item.kind == .text
            case .links: passesFilter = item.kind == .link
            case .images: passesFilter = item.kind == .image
            }
            return passesFilter && item.matches(query)
        }
    }

    func togglePin(_ item: PasteItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[index].isPinned.toggle()
        reorderPinnedItem(at: index)
        save()
    }

    func remove(_ item: PasteItem) {
        items.removeAll { $0.id == item.id }
        save()
    }

    func clearUnpinned() {
        items.removeAll { !$0.isPinned }
        save()
    }

    func clearAll() {
        items.removeAll()
        save()
    }

    func copy(_ item: PasteItem) {
        item.write(to: pasteboard)
        lastChangeCount = pasteboard.changeCount
        touch(item)
    }

    private func captureIfNeeded() {
        guard !isPaused, pasteboard.changeCount != lastChangeCount else { return }
        lastChangeCount = pasteboard.changeCount
        guard let item = PasteItem.from(pasteboard: pasteboard,
                                        sourceApp: NSWorkspace.shared.frontmostApplication?.localizedName) else { return }
        add(item)
    }

    func add(_ item: PasteItem) {
        guard !item.fingerprint.isEmpty else { return }
        if let existing = items.firstIndex(where: { $0.fingerprint == item.fingerprint }) {
            var updated = items.remove(at: existing)
            updated.createdAt = item.createdAt
            updated.sourceApp = item.sourceApp ?? updated.sourceApp
            items.insert(updated, at: 0)
        } else {
            items.insert(item, at: 0)
        }
        trim()
        save()
    }

    private func touch(_ item: PasteItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        var updated = items.remove(at: index)
        updated.createdAt = .now
        items.insert(updated, at: 0)
        save()
    }

    private func reorderPinnedItem(at index: Int) {
        guard items[index].isPinned else { return }
        let item = items.remove(at: index)
        let insertion = items.prefix { $0.isPinned }.count
        items.insert(item, at: insertion)
    }

    private func trim() {
        guard items.count > capacity else { return }
        let pinned = items.filter(\.isPinned)
        let recent = items.filter { !$0.isPinned }.prefix(max(0, capacity - pinned.count))
        items = pinned + recent
    }

    private func load() {
        guard persistsHistory, let data = defaults.data(forKey: Keys.history),
              let saved = try? JSONDecoder().decode([PasteItem].self, from: data) else { return }
        items = saved
        trim()
    }

    private func save() {
        guard persistsHistory, let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: Keys.history)
    }

}
