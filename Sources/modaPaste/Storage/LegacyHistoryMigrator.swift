import Foundation

struct LegacyMigrationResult: Equatable, Sendable {
    let migratedCount: Int
    let skippedCount: Int
    let didRemoveLegacyKey: Bool
}

enum LegacyHistoryMigrator {
    static let legacyHistoryKey = "modaPaste.history"

    private struct LegacyPasteItem: Codable {
        let id: UUID
        var kind: String
        var text: String
        var imageData: Data?
        var createdAt: Date
        var isPinned: Bool
        var sourceApp: String?
    }

    @discardableResult
    static func migrateIfNeeded(
        from defaults: UserDefaults,
        into store: HistoryStore
    ) -> LegacyMigrationResult {
        guard let data = defaults.data(forKey: legacyHistoryKey) else {
            return LegacyMigrationResult(migratedCount: 0, skippedCount: 0, didRemoveLegacyKey: false)
        }

        let decoder = JSONDecoder()
        guard let legacyItems = try? decoder.decode([LegacyPasteItem].self, from: data) else {
            return LegacyMigrationResult(migratedCount: 0, skippedCount: 0, didRemoveLegacyKey: false)
        }

        var migratedCount = 0
        var skippedCount = 0

        for legacy in legacyItems {
            let kind = ClipboardKind(rawValue: legacy.kind) ?? .text
            if kind == .image {
                guard let rawImage = legacy.imageData,
                      let artifacts = ClipboardIngestWorker.processAndStoreImage(
                          rawData: rawImage,
                          isPNG: isPNGHeader(rawImage),
                          into: store
                      ) else {
                    skippedCount += 1
                    continue
                }
                let item = PasteItem(
                    id: legacy.id,
                    kind: .image,
                    contentHash: artifacts.contentHash,
                    text: "",
                    imageBlobPath: artifacts.imageBlobPath,
                    thumbBlobPath: artifacts.thumbBlobPath,
                    sourceApp: legacy.sourceApp,
                    charCount: 0,
                    pixelWidth: artifacts.pixelWidth,
                    pixelHeight: artifacts.pixelHeight,
                    isPinned: legacy.isPinned,
                    createdAt: legacy.createdAt,
                    lastUsedAt: legacy.createdAt
                )
                store.upsert(item)
                migratedCount += 1
            } else {
                guard !legacy.text.isEmpty else {
                    skippedCount += 1
                    continue
                }
                let hash = ClipboardClassifier.sha256Hex(kind: kind, text: legacy.text)
                let item = PasteItem(
                    id: legacy.id,
                    kind: kind,
                    contentHash: hash,
                    text: legacy.text,
                    sourceApp: legacy.sourceApp,
                    charCount: legacy.text.count,
                    isPinned: legacy.isPinned,
                    createdAt: legacy.createdAt,
                    lastUsedAt: legacy.createdAt
                )
                store.upsert(item)
                migratedCount += 1
            }
        }

        defaults.removeObject(forKey: legacyHistoryKey)
        return LegacyMigrationResult(
            migratedCount: migratedCount,
            skippedCount: skippedCount,
            didRemoveLegacyKey: true
        )
    }

    private static func isPNGHeader(_ data: Data) -> Bool {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.count >= signature.count else { return false }
        return Array(data.prefix(signature.count)) == signature
    }
}
