import Foundation

struct LegacyMigrationResult: Equatable, Sendable {
    let migratedCount: Int
    let skippedCount: Int
    let failedCount: Int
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
        guard !store.isInMemory else {
            return LegacyMigrationResult(migratedCount: 0, skippedCount: 0, failedCount: 0, didRemoveLegacyKey: false)
        }

        guard let data = defaults.data(forKey: legacyHistoryKey) else {
            return LegacyMigrationResult(migratedCount: 0, skippedCount: 0, failedCount: 0, didRemoveLegacyKey: false)
        }

        let decoder = JSONDecoder()
        guard let legacyItems = try? decoder.decode([LegacyPasteItem].self, from: data) else {
            return LegacyMigrationResult(migratedCount: 0, skippedCount: 0, failedCount: 0, didRemoveLegacyKey: false)
        }

        var migratedCount = 0
        var skippedCount = 0
        var failedCount = 0
        var imageAttemptedCount = 0
        var imageSucceededCount = 0

        for legacy in legacyItems {
            let kind = ClipboardKind(rawValue: legacy.kind) ?? .text
            if kind == .image {
                guard let rawImage = legacy.imageData, !rawImage.isEmpty else {
                    skippedCount += 1
                    continue
                }
                imageAttemptedCount += 1
                guard let artifacts = ClipboardIngestWorker.processAndStoreImage(
                    rawData: rawImage,
                    isPNG: isPNGHeader(rawImage),
                    into: store
                ) else {
                    failedCount += 1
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
                switch store.upsertVerified(item) {
                case .success:
                    migratedCount += 1
                    imageSucceededCount += 1
                case .failure:
                    failedCount += 1
                }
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
                switch store.upsertVerified(item) {
                case .success:
                    migratedCount += 1
                case .failure:
                    failedCount += 1
                }
            }
        }

        let allImagesFailed = imageAttemptedCount > 0 && imageSucceededCount == 0
        guard failedCount == 0, !allImagesFailed else {
            return LegacyMigrationResult(
                migratedCount: migratedCount,
                skippedCount: skippedCount,
                failedCount: failedCount,
                didRemoveLegacyKey: false
            )
        }

        defaults.removeObject(forKey: legacyHistoryKey)
        return LegacyMigrationResult(
            migratedCount: migratedCount,
            skippedCount: skippedCount,
            failedCount: failedCount,
            didRemoveLegacyKey: true
        )
    }

    private static func isPNGHeader(_ data: Data) -> Bool {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.count >= signature.count else { return false }
        return Array(data.prefix(signature.count)) == signature
    }
}
