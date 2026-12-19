import Foundation
import Observation
import os

enum AppLanguage: String {
    case english = "en"
    case chinese = "zh-Hans"

    static func resolve(_ preferences: [String]) -> Self {
        for identifier in preferences {
            switch Locale(identifier: identifier).language.languageCode?.identifier {
            case "zh": return .chinese
            case "en": return .english
            default: continue
            }
        }
        return .english
    }
}

@Observable final class AppLocale {
    static let shared = AppLocale()

    private let current = OSAllocatedUnfairLock(initialState: AppLanguage.resolve(Locale.preferredLanguages))

    var language: AppLanguage {
        access(keyPath: \.language)
        return current.withLock { $0 }
    }

    @MainActor func refresh(preferences: [String] = Locale.preferredLanguages) -> Bool {
        let next = AppLanguage.resolve(preferences)
        guard language != next else { return false }
        withMutation(keyPath: \.language) { current.withLock { $0 = next } }
        return true
    }
}

func tr(_ zh: String, _ en: String) -> String {
    AppLocale.shared.language == .chinese ? zh : en
}
